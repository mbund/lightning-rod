//! Where entities were sent, tick by tick, for as many ticks as an owner keeps: so a check of what
//! a player did against what its client had (an anticheat rewinding to the tick of an answered
//! marker) can ask where an entity was then. Players see entities where they were sent, so what is
//! kept is what was sent, not where entities were. Nothing is kept unless an owner asks for it.

const std = @import("std");
const assert = std.debug.assert;

pub const History = struct {
    pub const Budget = struct {
        /// Ticks kept, as far back as the owner's checks rewind.
        ticks: u32 = 0,
        /// Positions a tick holds. A tick past it is marked, and asking across it answers unknown.
        positions: u32 = 0,
    };

    pub const Lookup = union(enum) {
        /// Nothing was sent of it since the tick: it was where it is now.
        current,
        /// The last position it was sent at or before the tick.
        sent: [3]f64,
        /// Past what is kept, or across a tick that held more than its budget.
        unknown,
    };

    const Entry = struct { entity: i32, position: [3]f64 };
    const Frame = struct { tick: u64 = 0, count: u32 = 0, full: bool = false };

    frames: []Frame,
    entries: []Entry,
    positions: u32,
    /// The tick being recorded, the first being 1.
    now: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, budget: Budget) !History {
        if ((budget.ticks == 0) != (budget.positions == 0)) return error.InvalidConfiguration;
        const frames = try allocator.alloc(Frame, budget.ticks);
        @memset(frames, .{});
        return .{ .frames = frames, .entries = try allocator.alloc(Entry, @as(usize, budget.ticks) * budget.positions), .positions = budget.positions };
    }

    pub fn kept(self: *const History) bool {
        return self.frames.len > 0;
    }

    /// A new tick, whose sends are recorded from now on. The oldest goes.
    pub fn begin(self: *History) void {
        if (!self.kept()) return;
        self.now += 1;
        self.frames[self.now % self.frames.len] = .{ .tick = self.now };
    }

    /// An entity was sent at `position` this tick.
    pub fn record(self: *History, entity: i32, position: [3]f64) void {
        if (!self.kept()) return;
        assert(self.now > 0);
        const slot = self.now % self.frames.len;
        const frame = &self.frames[slot];
        if (frame.count == self.positions) {
            frame.full = true;
            return;
        }
        self.entries[slot * self.positions + frame.count] = .{ .entity = entity, .position = position };
        frame.count += 1;
    }

    /// Where an entity was as its viewers had been sent by the end of `tick`.
    pub fn lookup(self: *const History, entity: i32, tick: u64) Lookup {
        assert(tick <= self.now);
        if (tick == self.now) return .current;
        // Sent after the tick, it was elsewhere then.
        var later = self.now;
        while (later > tick) : (later -= 1) {
            const frame = self.frameOf(later) orelse return .unknown;
            if (frame.full) return .unknown;
            if (self.lastIn(later, entity) != null) break;
        } else return .current;
        var earlier = tick;
        while (earlier > 0) : (earlier -= 1) {
            const frame = self.frameOf(earlier) orelse return .unknown;
            // A full tick may have dropped its last send of it.
            if (frame.full) return .unknown;
            if (self.lastIn(earlier, entity)) |position| return .{ .sent = position };
        }
        return .unknown;
    }

    fn frameOf(self: *const History, tick: u64) ?Frame {
        if (!self.kept() or tick == 0 or self.now - tick >= self.frames.len) return null;
        const frame = self.frames[tick % self.frames.len];
        assert(frame.tick == tick);
        return frame;
    }

    fn lastIn(self: *const History, tick: u64, entity: i32) ?[3]f64 {
        const slot = tick % self.frames.len;
        const frame = self.frames[slot];
        var index = frame.count;
        while (index > 0) {
            index -= 1;
            const entry = self.entries[slot * self.positions + index];
            if (entry.entity == entity) return entry.position;
        }
        return null;
    }
};

test "history answers where an entity was sent as of a tick it keeps, and unknown past that" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);
    const random = prng.random();
    const budget: History.Budget = .{ .ticks = 8, .positions = 6 };
    var history = try History.init(arena.allocator(), budget);
    // A model: every send, by tick, and which ticks went past their budget.
    const ticks = 400;
    const entities = 5;
    var sent: [ticks + 1][entities]?[3]f64 = @splat(@splat(null));
    var overflowed: [ticks + 1]bool = @splat(false);
    var counts: [ticks + 1]u32 = @splat(0);
    for (1..ticks + 1) |tick| {
        history.begin();
        try std.testing.expectEqual(@as(u64, tick), history.now);
        for (0..random.uintAtMost(usize, 8)) |_| {
            const entity: i32 = @intCast(random.uintLessThan(u32, entities));
            const position: [3]f64 = .{ @floatFromInt(tick), @floatFromInt(entity), random.float(f64) };
            history.record(entity, position);
            if (counts[tick] == budget.positions) {
                overflowed[tick] = true;
                continue;
            }
            counts[tick] += 1;
            sent[tick][@intCast(entity)] = position;
        }
        for (0..entities) |entity| for (tick -| (budget.ticks + 2)..tick + 1) |asked| {
            const expected: History.Lookup = expected: {
                if (asked == tick) break :expected .current;
                var later = tick;
                const moved = while (later > asked) : (later -= 1) {
                    if (tick - later >= budget.ticks or overflowed[later]) break :expected .unknown;
                    if (sent[later][entity] != null) break true;
                } else false;
                if (!moved) break :expected .current;
                var earlier = asked;
                while (earlier > 0) : (earlier -= 1) {
                    if (tick - earlier >= budget.ticks or overflowed[earlier]) break :expected .unknown;
                    if (sent[earlier][entity]) |position| break :expected .{ .sent = position };
                }
                break :expected .unknown;
            };
            try std.testing.expectEqualDeep(expected, history.lookup(@intCast(entity), asked));
        };
    }
}

test "a history nobody keeps holds nothing" {
    var history = try History.init(std.testing.allocator, .{});
    history.begin();
    history.record(3, .{ 1, 2, 3 });
    try std.testing.expectEqual(@as(u64, 0), history.now);
    try std.testing.expectError(error.InvalidConfiguration, History.init(std.testing.allocator, .{ .ticks = 2 }));
}
