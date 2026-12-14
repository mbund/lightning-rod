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
