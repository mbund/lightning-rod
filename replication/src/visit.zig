//! Which of a kind's entities its replication looks at in a tick: those tracking changed an
//! audience of, those whose replicated state changed, and those some viewer is owed whole.
//! Nothing else has anything to send, so the rest are never walked.
//!
//! All go in entity id order. Those owed are kept in that order from tick to tick, as a viewer
//! with no room can be owed thousands for many ticks: each tick puts in only those newly owed,
//! and the walk passes over the rest of those a full viewer waits on without reading them.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const entities = @import("entities");
const Tracking = @import("tracking.zig").Tracking;

const IndexSet = lightning_rod.system.IndexSet;
const Reserved = lightning_rod.system.Reserved;
const assert = std.debug.assert;

pub const Visit = struct {
    /// An owed slot and the entity it held when it was put in order: a slot let go and taken
    /// again holds another, which goes in again where its own id puts it.
    pub const Owed = struct { id: entities.Id, slot: u32 };

    /// Slots whose replicated state changed since they were last visited, as their kind says.
    changed: IndexSet,
    /// The slots a tick's visit takes, those of tracking's changes and those marked, and of
    /// them those marked, which go whatever their viewers' room. Good until the next collect.
    taken: IndexSet,
    marked: IndexSet,
    /// Slots a viewer missed a delta of, or is owed whole, until it has it.
    owed: IndexSet,
    /// Those owed since the last collect, or put in order under another entity: the next
    /// collect puts them in order.
    fresh: IndexSet,
    /// The owed by id, as of the last collect, and room to make the next order in.
    owed_order: entities.Array(Owed),
    spare: entities.Array(Owed),
    /// The slots taken this tick and their ids, by id, and room to put the fresh in order: each
    /// with its id, so putting them in order reads nothing else. Both are reserved room, valid
    /// below `count` and the fresh count.
    order: []Owed,
    count: usize = 0,
    sorting: []Owed,

    pub fn init(allocator: std.mem.Allocator, pool: *entities.Pool, slots: usize) !Visit {
        return .{
            .changed = try .init(allocator, slots),
            .taken = try .init(allocator, slots),
            .marked = try .init(allocator, slots),
            .owed = try .init(allocator, slots),
            .fresh = try .init(allocator, slots),
            .owed_order = try .init(allocator, pool),
            .spare = try .init(allocator, pool),
            .order = (try Reserved(Owed).init(allocator, slots)).first(slots),
            .sorting = (try Reserved(Owed).init(allocator, slots)).first(slots),
        };
    }

    /// What clients have of the entity in a slot changed: its next visit sends it.
    pub fn mark(self: *Visit, slot: u32) void {
        self.changed.insert(slot);
    }

    /// A viewer missed a delta of it, or is owed it whole: it is visited until every viewer
    /// has it.
    pub fn owe(self: *Visit, slot: u32) void {
        if (self.owed.contains(slot)) return;
        self.owed.insert(slot);
        self.fresh.insert(slot);
    }

    /// Its viewers have it whole again, or it has none.
    pub fn settle(self: *Visit, slot: u32) void {
        self.owed.remove(slot);
        self.fresh.remove(slot);
    }

    /// Whether a slot is owed now.
    pub fn isOwed(self: *const Visit, slot: u32) bool {
        return self.owed.contains(slot);
    }

    /// Whether the tick's visit takes a slot, as a change or as marked.
    pub fn isTaken(self: *const Visit, slot: u32) bool {
        return self.taken.contains(slot);
    }

    /// Whether a slot the visit takes was marked, rather than taken for its audience alone.
    pub fn isMarked(self: *const Visit, slot: u32) bool {
        return self.marked.contains(slot);
    }

    /// Puts the tick's visit in order: those of the trackers' changes and those marked, by id,
    /// in `order`, and those owed, by id, in `owed_order`. The walk merges the two.
    pub fn collect(self: *Visit, tracking: *const Tracking, trackers: []const Tracking.TrackerId, directory: *const entities.Directory) !void {
        self.count = 0;
        self.taken.clear();
        self.marked.clear();
        for (self.changed.values()) |slot| self.marked.insert(slot);
        for (trackers) |tracker| {
            var changes = tracking.changesOf(tracker);
            while (changes.next()) |change| self.changed.insert(change.slot);
        }
        for (self.changed.values()) |slot| {
            assert(slot < directory.high());
            self.taken.insert(slot);
            self.order[self.count] = .{ .id = directory.entry(@intCast(slot)).id, .slot = @intCast(slot) };
            self.count += 1;
        }
        self.changed.clear();
        // Slots and so ids are distinct, so the order is total and an unstable sort gives one result.
        std.sort.pdq(Owed, self.order[0..self.count], {}, byId);

        // Those still owed under the entity they were put in order for keep their places; one
        // owed again, or under another entity now, goes in afresh.
        self.spare.len = 0;
        try self.spare.reserve(self.owed_order.len);
        for (0..self.owed_order.len) |at| {
            const entry = self.owed_order.at(at).*;
            if (!self.owed.contains(entry.slot) or self.fresh.contains(entry.slot)) continue;
            if (directory.entry(entry.slot).id != entry.id) {
                self.fresh.insert(entry.slot);
                continue;
            }
            self.spare.at(self.spare.grow() catch unreachable).* = entry;
        }
        const fresh = self.sorting[0..self.fresh.values().len];
        for (fresh, self.fresh.values()) |*entry, value| entry.* = .{ .id = directory.entry(@intCast(value)).id, .slot = @intCast(value) };
        self.fresh.clear();
        std.sort.pdq(Owed, fresh, {}, byId);
        // The two in order, merged.
        self.owed_order.len = 0;
        try self.owed_order.reserve(self.spare.len + fresh.len);
        var kept: usize = 0;
        var added: usize = 0;
        while (kept < self.spare.len or added < fresh.len) {
            const take_kept = added == fresh.len or (kept < self.spare.len and self.spare.at(kept).id < fresh[added].id);
            const entry: Owed = if (take_kept) self.spare.at(kept).* else fresh[added];
            if (take_kept) kept += 1 else added += 1;
            self.owed_order.at(self.owed_order.grow() catch unreachable).* = entry;
        }
    }

    fn byId(_: void, a: Owed, b: Owed) bool {
        return a.id < b.id;
    }
};
